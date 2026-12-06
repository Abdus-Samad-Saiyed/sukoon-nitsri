import { Component, inject } from '@angular/core';
import { AsyncPipe } from '@angular/common';
import { map } from 'rxjs/operators';
import { ToasterService } from '../../services/toaster.service';
import { ToasterComponent } from '../toaster/toaster.component';

@Component({
  selector: 'app-toaster-container',
  imports: [AsyncPipe, ToasterComponent],
  templateUrl: './toaster-container.component.html',
  styleUrl: './toaster-container.component.scss',
})
export class ToasterContainerComponent {
  protected toaster = inject(ToasterService);
  protected priorityToasts$ = this.toaster.toasts$.pipe(
    map(list => list.filter(t => t.priority))
  );
  protected regularToasts$ = this.toaster.toasts$.pipe(
    map(list => list.filter(t => !t.priority))
  );
}
